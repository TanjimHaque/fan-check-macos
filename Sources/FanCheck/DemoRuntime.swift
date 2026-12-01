import FanCore
import Foundation

private final class DemoJournal: RecoveryJournal {
    var pending = false
    func arm() -> Bool { pending = true; return true }
    func clear() -> Bool { pending = false; return true }
}

private final class DemoHardware: FanHardware {
    var readings = HardwareSnapshot.preview

    init() {
        for index in readings.fans.indices { readings.fans[index].mode = 0 }
    }

    func advance(elapsed: Double) {
        readings.cpu = 61 + 9 * sin(elapsed / 12)
        readings.gpu = 56 + 7 * sin(elapsed / 19)
        for index in readings.fans.indices {
            let fan = readings.fans[index]
            let actual = fan.actual ?? 0
            let goal = fan.target ?? 0
            readings.fans[index].actual = actual + (goal - actual) * 0.44
        }
    }

    func sample() -> HardwareSnapshot { readings }

    func setManual(fan: Int) -> Bool {
        readings.fans[fan].mode = 1
        return true
    }

    func target(fan: Int, rpm: Double) -> Bool {
        readings.fans[fan].target = rpm
        return true
    }

    func restore(fan: Int) -> Bool {
        readings.fans[fan].mode = 0
        readings.fans[fan].target = fan == 0 ? 1522 : 1643
        return true
    }
}

final class DemoRuntime {
    private let start = ProcessInfo.processInfo.systemUptime
    private let hardware: DemoHardware
    private let controller: FanController
    private let user: UInt32 = 501
    private var elapsed: Double { ProcessInfo.processInfo.systemUptime - start }

    init(profile: Profile) {
        let hardware = DemoHardware()
        self.hardware = hardware
        controller = FanController(hardware: hardware, journal: DemoJournal())
        _ = submit(.init(.apply, mode: .curve, profile: profile))
    }

    func tick() -> ServiceState {
        let time = elapsed
        hardware.advance(elapsed: time)
        controller.tick(now: time, console: user)
        return controller.state
    }

    func submit(_ command: ServiceCommand) -> ServiceReply {
        controller.handle(command, user: user, console: user, now: elapsed)
    }
}
