import Darwin
import FanCore
import Foundation

final class DiskJournal: RecoveryJournal {
    private let url = FanCheckService.journalFile
    var pending: Bool { FileManager.default.fileExists(atPath: url.path) }

    func arm() -> Bool {
        if pending { return true }
        let file = open(url.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_EXCL | O_CREAT, 0o600)
        guard file >= 0 else { return false }
        let saved = fsync(file) == 0
        close(file)
        return saved && syncDirectory()
    }

    func clear() -> Bool {
        guard unlink(url.path) == 0 || errno == ENOENT else { return false }
        return syncDirectory()
    }

    private func syncDirectory() -> Bool {
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        guard folder >= 0 else { return false }
        defer { close(folder) }
        return fsync(folder) == 0
    }
}

final class ControllerLock {
    private let descriptor: Int32

    init?() {
        let path = FanCheckService.support.appendingPathComponent("Controller.lock").path
        let file = open(path, O_WRONLY | O_CLOEXEC | O_CREAT | O_NOFOLLOW, 0o600)
        guard file >= 0 else { return nil }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else { close(file); return nil }
        descriptor = file
    }

    deinit { close(descriptor) }
}

func settlePowerChange(_ controller: FanController, sleeping: Bool, console: UInt32?) {
    let process = ProcessInfo.processInfo
    controller.powerChanged(sleeping: sleeping, console: console, now: process.systemUptime)
    guard sleeping else { return }
    // The SMC can acknowledge the mode change before its readback reflects it.
    for _ in 0..<12 where controller.status.phase == .recovering {
        Thread.sleep(forTimeInterval: 0.12)
        controller.tick(now: process.systemUptime, console: console)
    }
}
