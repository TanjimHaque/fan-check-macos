import Foundation
import FanCore

private var failures = 0
private var scenarios = 0

private func failure(_ message: String, _ line: UInt) {
    failures += 1
    fputs("FAIL line \(line): \(message)\n", stderr)
}

private func expect(_ actual: Bool, line: UInt = #line) {
    if !actual { failure("Expected true.", line) }
}

private func expectFalse(_ actual: Bool, line: UInt = #line) {
    if actual { failure("Expected false.", line) }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
    if actual != expected { failure("Expected \(expected), got \(actual).", line) }
}

private func expectEqual(_ actual: Double, _ expected: Double, accuracy: Double, line: UInt = #line) {
    if abs(actual - expected) > accuracy { failure("Expected \(expected), got \(actual).", line) }
}

private func expectThrow<T>(_ expression: @autoclosure () throws -> T, line: UInt = #line) {
    do { _ = try expression(); failure("Expected an error.", line) }
    catch {}
}

private func expectPresent<T>(_ actual: T?, line: UInt = #line) {
    if actual == nil { failure("Expected a value.", line) }
}

private func expectAtMost<T: Comparable>(_ a: T, _ b: T, line: UInt = #line) { expect(a <= b, line: line) }
private func expectAtLeast<T: Comparable>(_ a: T, _ b: T, line: UInt = #line) { expect(a >= b, line: line) }
private func expectGreater<T: Comparable>(_ a: T, _ b: T, line: UInt = #line) { expect(a > b, line: line) }

private func run(_ name: String, _ test: () throws -> Void) {
    scenarios += 1
    let before = failures
    do { try test() }
    catch { failure(error.localizedDescription, 0) }
    if failures == before { print("PASS \(name)") }
}

private final class MemoryJournal: RecoveryJournal {
    var pending = false
    var armingWorks = true
    func arm() -> Bool { pending = armingWorks; return pending }
    func clear() -> Bool { pending = false; return true }
}

private final class SimulatedMac: FanHardware {
    var reading = HardwareSnapshot.preview
    var allowManual = true
    var rejectsTargetOn: Int?
    var delaysTargetReadback = false
    var delaysRestorationReadback = false
    var blocksRestore = false
    var manualAttempts = 0
    var targets: [Int: Double] = [:]
    var restoreAttempts = 0

    init(parked: Bool = false) {
        for index in reading.fans.indices {
            reading.fans[index].mode = parked ? 3 : 0
            if parked {
                reading.fans[index].actual = 0
                reading.fans[index].target = 0
            }
        }
    }

    func sample() -> HardwareSnapshot { reading }

    func setManual(fan: Int) -> Bool {
        manualAttempts += 1
        guard allowManual else { return false }
        reading.fans[fan].mode = 1
        return true
    }

    func target(fan: Int, rpm: Double) -> Bool {
        guard rejectsTargetOn != fan, reading.fans[fan].mode == 1,
              reading.fans[fan].limits?.contains(rpm) == true else { return false }
        targets[fan] = rpm
        reading.fans[fan].actual = rpm
        if !delaysTargetReadback { reading.fans[fan].target = rpm }
        return true
    }

    func restore(fan: Int) -> Bool {
        restoreAttempts += 1
        guard !blocksRestore else { return false }
        if !delaysRestorationReadback { reading.fans[fan].mode = 0 }
        return true
    }

    func wakeParkedFans() {
        for index in reading.fans.indices {
            reading.fans[index].actual = 1550
            reading.fans[index].target = 1550
        }
        allowManual = true
    }
}

final class ProfileTests {
    func testInterpolationAndBounds() {
        let setting = FanSetting(points: [.init(40, 10), .init(60, 50), .init(80, 100)])
        expectEqual(setting.speed(at: 20), 0.1, accuracy: 0.0001)
        expectEqual(setting.speed(at: 50), 0.3, accuracy: 0.0001)
        expectEqual(setting.speed(at: 70), 0.75, accuracy: 0.0001)
        expectEqual(setting.speed(at: 94), 1, accuracy: 0.0001)
    }

    func testProfileDocumentRoundTripAndRejections() throws {
        let profile = Profile.presets[1]
        let encoded = try JSONEncoder().encode(ProfileDocument(profile: profile))
        expectEqual(try ProfileDocument.decode(encoded), profile)
        expectThrow(try ProfileDocument.decode(Data(repeating: 0, count: ProfileDocument.byteLimit + 1)))

        var document = ProfileDocument(profile: profile)
        document.version = 8
        expectThrow(try ProfileDocument.decode(JSONEncoder().encode(document)))
        var invalid = profile
        invalid.right.points[1].temperature = invalid.right.points[0].temperature
        expectThrow(try invalid.validated())
        invalid = profile
        invalid.response.riseRate = .nan
        expectThrow(try invalid.validated())
        invalid = profile
        invalid.name = "\n"
        expectThrow(try invalid.validated())
    }

    func testIndependentAndLinkedFixedTargets() {
        var profile = Profile.presets[1]
        profile.left.fixedRPM = 2000
        profile.right.fixedRPM = 4200
        var engine = CurveEngine()
        let linked = engine.targets(profile: profile, mode: .fixed, snapshot: .preview, now: 1)
        expectEqual(linked, [0: 2000, 1: 2000])
        profile.linked = false
        let unlinked = engine.targets(profile: profile, mode: .fixed, snapshot: .preview, now: 2)
        expectEqual(unlinked, [0: 2000, 1: 4200])
        profile.left.fixedRPM = 9000
        profile.right.fixedRPM = 600
        let bounded = engine.targets(profile: profile, mode: .fixed, snapshot: .preview, now: 3)
        expectEqual(bounded, [0: 5348, 1: 1499])
    }

    func testCurveTracksIndependentTemperaturesWithCooldownAndRampLimits() {
        var profile = Profile(name: "Bench", points: [.init(35, 0), .init(80, 100)])
        profile.linked = false
        profile.right.points = [.init(35, 0), .init(85, 30)]
        profile.response.riseRate = 250
        profile.response.fallRate = 100
        profile.response.cooldown = 6
        profile.source = .cpu
        var engine = CurveEngine()
        var sample = SimulatedMac(parked: true).reading
        sample.cpu = 40
        let cold = engine.targets(profile: profile, mode: .curve, snapshot: sample, now: 0)!
        sample.cpu = 74
        let hot = engine.targets(profile: profile, mode: .curve, snapshot: sample, now: 1)!
        expectAtMost(hot[0]!, cold[0]! + 250)
        expectGreater(hot[0]!, hot[1]!)
        let higher = engine.targets(profile: profile, mode: .curve, snapshot: sample, now: 3)!
        sample.cpu = 35
        let delayed = engine.targets(profile: profile, mode: .curve, snapshot: sample, now: 4)!
        expectAtLeast(delayed[0]!, higher[0]!)
        let falling = engine.targets(profile: profile, mode: .curve, snapshot: sample, now: 8)!
        expectEqual(falling[0], delayed[0]! - 400)
    }

    func testUnselectedHotSensorStillRaisesTheSafetyFloor() {
        var profile = Profile.presets[0]
        profile.source = .cpu
        profile.left.fixedRPM = 1500
        var sample = HardwareSnapshot.preview
        sample.cpu = 42
        sample.gpu = 85
        var engine = CurveEngine()
        let targets = engine.targets(profile: profile, mode: .fixed, snapshot: sample, now: 1)
        expectGreater(targets?[0] ?? 0, 4500)
    }
}

final class ControllerTests {
    private let owner: UInt32 = 501

    @discardableResult
    private func apply(_ controller: FanController, mode: ControlMode = .curve, at time: Double = 0) -> ServiceReply {
        controller.handle(.init(.apply, mode: mode, profile: Profile.presets[1]), user: owner, console: owner, now: time)
    }

    @discardableResult
    private func command(_ action: ServiceCommand.Action, _ controller: FanController, at time: Double) -> ServiceReply {
        controller.handle(.init(action), user: owner, console: owner, now: time)
    }

    func testProfileRunsWithoutClientThenRestartRestoresSystem() {
        let mac = SimulatedMac()
        let journal = MemoryJournal()
        let controller = FanController(hardware: mac, journal: journal)
        apply(controller)
        expect(journal.pending)
        mac.reading.cpu = 74
        controller.tick(now: 8, console: owner)
        expectEqual(controller.status.phase, .active)
        expect(mac.reading.fans.allSatisfy { $0.mode == 1 })

        let restarted = FanController(hardware: mac, journal: journal)
        restarted.tick(now: 10, console: owner)
        expectEqual(restarted.status.phase, .system)
        expect(mac.reading.fans.allSatisfy(\.automatic))
        expectFalse(journal.pending)
    }

    func testMaxTestReturnsToPriorProfileWhenFinishedOrCanceled() {
        let mac = SimulatedMac()
        let journal = MemoryJournal()
        let controller = FanController(hardware: mac, journal: journal)
        apply(controller, mode: .fixed)
        command(.test, controller, at: 1)
        expectEqual(controller.status.phase, .testing)
        expectEqual(mac.targets, [0: 5348, 1: 5776])
        controller.tick(now: 10, console: owner)
        expectEqual(controller.status.secondsRemaining, 1)
        controller.tick(now: 11, console: owner)
        expectEqual(controller.status.mode, .fixed)
        expectEqual(mac.targets, [0: 2500, 1: 2500])

        command(.test, controller, at: 13)
        command(.cancelTest, controller, at: 15)
        expectEqual(controller.status.phase, .active)
        command(.system, controller, at: 16)
        expect(mac.reading.fans.allSatisfy(\.automatic))
        expect(journal.pending)
    }

    func testStandaloneTestReturnsToSystem() {
        let mac = SimulatedMac()
        let controller = FanController(hardware: mac, journal: MemoryJournal())
        command(.test, controller, at: 1)
        controller.tick(now: 11, console: owner)
        expectEqual(controller.status.phase, .system)
        expectEqual(controller.status.lastTest?.passed, true)
        expect(mac.reading.fans.allSatisfy(\.automatic))
    }

    func testMaxTestReportsFailureForAWeakFanAndRestoresSystem() {
        let mac = SimulatedMac()
        let controller = FanController(hardware: mac, journal: MemoryJournal())
        apply(controller, mode: .fixed)
        command(.test, controller, at: 1)
        mac.reading.fans[1].actual = 4100
        controller.tick(now: 6, console: owner)
        controller.tick(now: 11, console: owner)
        expectEqual(controller.status.lastTest?.passed, false)
        expectEqual(controller.status.lastTest?.peakRPM[1], 4100)
        expectEqual(controller.status.mode, .system)
        expect(mac.reading.fans.allSatisfy(\.automatic))
    }

    func testLateTargetReadbackIsToleratedButMissingConfirmationRestoresSystem() {
        let mac = SimulatedMac()
        let controller = FanController(hardware: mac, journal: MemoryJournal())
        mac.delaysTargetReadback = true
        apply(controller, mode: .fixed)
        controller.tick(now: 1, console: owner)
        expectEqual(controller.status.phase, .active)
        mac.reading.fans[0].target = 2500
        mac.reading.fans[1].target = 2500
        controller.tick(now: 1.8, console: owner)
        expectEqual(controller.status.phase, .active)
        var faster = Profile.presets[1]
        faster.left.fixedRPM = 3300
        _ = controller.handle(.init(.apply, mode: .fixed, profile: faster), user: owner, console: owner, now: 2)
        controller.tick(now: 3.9, console: owner)
        expectEqual(controller.status.phase, .active)
        controller.tick(now: 4.1, console: owner)
        expectEqual(controller.status.phase, .suspended)
        expect(mac.reading.fans.allSatisfy(\.automatic))
    }

    func testParkedFansWaitAndRetryWhenSpinning() {
        let mac = SimulatedMac(parked: true)
        mac.allowManual = false
        let journal = MemoryJournal()
        let controller = FanController(hardware: mac, journal: journal)
        apply(controller)
        expectEqual(controller.status.phase, .waiting)
        expect(journal.pending)
        controller.tick(now: 4, console: owner)
        expectEqual(mac.manualAttempts, 1)
        mac.wakeParkedFans()
        controller.tick(now: 8, console: owner)
        expectEqual(controller.status.phase, .active)
        expectEqual(mac.manualAttempts, 3)
    }

    func testHotOrMissingReadingsRestoreSystem() {
        let mac = SimulatedMac()
        let journal = MemoryJournal()
        let controller = FanController(hardware: mac, journal: journal)
        apply(controller)
        mac.reading.gpu = 91
        controller.tick(now: 1, console: owner)
        expectEqual(controller.status.phase, .suspended)
        expect(mac.reading.fans.allSatisfy(\.automatic))
        mac.reading.gpu = 62
        apply(controller, at: 2)
        mac.reading.cpu = nil
        controller.tick(now: 3, console: owner)
        expectEqual(controller.status.phase, .suspended)
        expect(journal.pending)
    }

    func testPartialWriteFailureRestoresBothFansAndRetriesRecovery() {
        let mac = SimulatedMac()
        let journal = MemoryJournal()
        let controller = FanController(hardware: mac, journal: journal)
        mac.rejectsTargetOn = 1
        mac.blocksRestore = true
        apply(controller)
        expectEqual(controller.status.phase, .recovering)
        expect(journal.pending)
        mac.blocksRestore = false
        controller.tick(now: 2, console: owner)
        expectEqual(controller.status.phase, .system)
        expect(mac.reading.fans.allSatisfy(\.automatic))
        expect(journal.pending)
    }

    func testRecoveryWaitsForFreshAutomaticModesAndRetainsOwnershipWithoutTheJournal() {
        let mac = SimulatedMac()
        let journal = MemoryJournal()
        let controller = FanController(hardware: mac, journal: journal)
        apply(controller)
        journal.pending = false
        mac.delaysRestorationReadback = true
        command(.system, controller, at: 1)
        expectEqual(controller.status.phase, .recovering)
        expect(journal.pending)
        expectEqual(mac.reading.fans.map(\.mode), [1, 1])
        mac.delaysRestorationReadback = false
        controller.tick(now: 2, console: owner)
        expectEqual(controller.status.phase, .system)
        expect(journal.pending)
        expect(mac.reading.fans.allSatisfy(\.automatic))
    }

    func testAReplacementHelperRestoresModesThatReappearWhenTheWriterCloses() {
        let mac = SimulatedMac()
        let journal = MemoryJournal()
        let controller = FanController(hardware: mac, journal: journal)
        apply(controller)
        command(.system, controller, at: 1)
        expect(mac.reading.fans.allSatisfy(\.automatic))
        expect(journal.pending)

        // Reproduce the modes seen on the M1 Max after the original connection closes.
        mac.reading.fans[0].mode = 1
        mac.reading.fans[1].mode = 1
        let replacement = FanController(hardware: mac, journal: journal)
        replacement.tick(now: 2, console: owner)
        expect(mac.reading.fans.allSatisfy(\.automatic))
        expectFalse(journal.pending)
        expectEqual(replacement.status.phase, .system)
    }

    func testSleepWakeAndLogout() {
        let mac = SimulatedMac()
        let controller = FanController(hardware: mac, journal: MemoryJournal())
        apply(controller)
        controller.powerChanged(sleeping: true, console: owner, now: 2)
        expectEqual(controller.status.phase, .paused)
        expect(mac.reading.fans.allSatisfy(\.automatic))
        controller.powerChanged(sleeping: false, console: owner, now: 3)
        expectEqual(controller.status.phase, .active)
        controller.tick(now: 4, console: nil)
        expectEqual(controller.status.phase, .suspended)
        expect(mac.reading.fans.allSatisfy(\.automatic))
        controller.tick(now: 5, console: owner)
        expectFalse(mac.reading.fans.contains { $0.mode == 1 })
    }

    func testWakeWaitsForTelemetryWithoutReacquiringTheFans() {
        let mac = SimulatedMac()
        let controller = FanController(hardware: mac, journal: MemoryJournal())
        apply(controller)
        controller.powerChanged(sleeping: true, console: owner, now: 2)
        mac.reading.cpu = nil
        controller.powerChanged(sleeping: false, console: owner, now: 3)
        controller.tick(now: 8, console: owner)
        expectEqual(controller.status.phase, .paused)
        expect(mac.reading.fans.allSatisfy(\.automatic))
        mac.reading.cpu = 65
        controller.tick(now: 9, console: owner)
        expectEqual(controller.status.phase, .active)
        controller.powerChanged(sleeping: true, console: owner, now: 10)
        mac.reading.cpu = nil
        controller.powerChanged(sleeping: false, console: owner, now: 11)
        controller.tick(now: 20, console: owner)
        expectEqual(controller.status.phase, .suspended)
        expect(mac.reading.fans.allSatisfy(\.automatic))
    }

    func testNewConsoleSessionRestoresBeforeApplyingItsOwnProfile() {
        let mac = SimulatedMac()
        let controller = FanController(hardware: mac, journal: MemoryJournal())
        apply(controller)
        let result = controller.handle(.init(.apply, mode: .fixed, profile: Profile.presets[1]),
                                       user: 502, console: 502, now: 1)
        expectEqual(result.error, nil)
        expectEqual(mac.restoreAttempts, 2)
        expectEqual(mac.manualAttempts, 4)
        expectEqual(controller.status.mode, .fixed)
    }

    func testUnverifiedWritesDisabledAndOtherUserRejected() {
        let mac = SimulatedMac()
        let journal = MemoryJournal()
        let controller = FanController(hardware: mac, journal: journal)
        let wrongUser = controller.handle(.init(.apply, mode: .fixed, profile: Profile.presets[1]),
            user: 502, console: owner, now: 0)
        expectPresent(wrongUser.error)
        controller.disableWrites()
        apply(controller)
        expectEqual(controller.status.phase, .suspended)
        expectEqual(mac.manualAttempts, 0)
        expectFalse(journal.pending)
    }

    func testExternalControllerIsPreserved() {
        let mac = SimulatedMac()
        let controller = FanController(hardware: mac, journal: MemoryJournal())
        mac.reading.fans[0].mode = 1
        apply(controller)
        expectEqual(controller.status.phase, .suspended)
        expectEqual(mac.reading.fans[0].mode, 1)
        expectEqual(mac.manualAttempts, 0)
        command(.system, controller, at: 2)
        expect(mac.reading.fans.allSatisfy(\.automatic))
    }
}

run("testInterpolationAndBounds", ProfileTests().testInterpolationAndBounds)
run("testProfileDocumentRoundTripAndRejections", ProfileTests().testProfileDocumentRoundTripAndRejections)
run("testIndependentAndLinkedFixedTargets", ProfileTests().testIndependentAndLinkedFixedTargets)
run("testCurveTracksIndependentTemperaturesWithCooldownAndRampLimits", ProfileTests().testCurveTracksIndependentTemperaturesWithCooldownAndRampLimits)
run("testUnselectedHotSensorStillRaisesTheSafetyFloor", ProfileTests().testUnselectedHotSensorStillRaisesTheSafetyFloor)
run("testProfileRunsWithoutClientThenRestartRestoresSystem", ControllerTests().testProfileRunsWithoutClientThenRestartRestoresSystem)
run("testMaxTestReturnsToPriorProfileWhenFinishedOrCanceled", ControllerTests().testMaxTestReturnsToPriorProfileWhenFinishedOrCanceled)
run("testStandaloneTestReturnsToSystem", ControllerTests().testStandaloneTestReturnsToSystem)
run("testMaxTestReportsFailureForAWeakFanAndRestoresSystem", ControllerTests().testMaxTestReportsFailureForAWeakFanAndRestoresSystem)
run("testLateTargetReadbackIsToleratedButMissingConfirmationRestoresSystem", ControllerTests().testLateTargetReadbackIsToleratedButMissingConfirmationRestoresSystem)
run("testParkedFansWaitAndRetryWhenSpinning", ControllerTests().testParkedFansWaitAndRetryWhenSpinning)
run("testHotOrMissingReadingsRestoreSystem", ControllerTests().testHotOrMissingReadingsRestoreSystem)
run("testPartialWriteFailureRestoresBothFansAndRetriesRecovery", ControllerTests().testPartialWriteFailureRestoresBothFansAndRetriesRecovery)
run("testRecoveryWaitsForFreshAutomaticModesAndRetainsOwnershipWithoutTheJournal", ControllerTests().testRecoveryWaitsForFreshAutomaticModesAndRetainsOwnershipWithoutTheJournal)
run("testAReplacementHelperRestoresModesThatReappearWhenTheWriterCloses", ControllerTests().testAReplacementHelperRestoresModesThatReappearWhenTheWriterCloses)
run("testSleepWakeAndLogout", ControllerTests().testSleepWakeAndLogout)
run("testWakeWaitsForTelemetryWithoutReacquiringTheFans", ControllerTests().testWakeWaitsForTelemetryWithoutReacquiringTheFans)
run("testNewConsoleSessionRestoresBeforeApplyingItsOwnProfile", ControllerTests().testNewConsoleSessionRestoresBeforeApplyingItsOwnProfile)
run("testUnverifiedWritesDisabledAndOtherUserRejected", ControllerTests().testUnverifiedWritesDisabledAndOtherUserRejected)
run("testExternalControllerIsPreserved", ControllerTests().testExternalControllerIsPreserved)
print("\(scenarios) scenarios, \(failures) failures")
exit(failures == 0 ? 0 : 1)
