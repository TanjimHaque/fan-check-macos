import Foundation
import SystemConfiguration
import CSMC
import FanCore
import Darwin
import os

private let log = Logger(subsystem: FanCheckService.appID, category: "Controller")

private final class DiskJournal: RecoveryJournal {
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

private final class Host {
    private let queue = DispatchQueue(label: "io.fancheck.macos.controls")
    private let controller = FanController(hardware: SMCFanHardware(allowsWrites: true), journal: DiskJournal())
    private var lastPhase: ControllerPhase = .system

    private static func consoleUID() -> UInt32? {
        var uid: uid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?,
              name != "loginwindow", uid >= 500 else { return nil }
        return uid
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func tick() {
        controller.tick(now: now, console: Self.consoleUID())
        recordPhase()
    }

    func startTimer() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        return timer
    }

    func powerChanged(sleeping: Bool) {
        queue.sync {
            controller.powerChanged(sleeping: sleeping, console: Self.consoleUID(), now: now)
            recordPhase()
        }
    }

    func disableWrites() {
        queue.sync { controller.disableWrites() }
    }

    func stop() {
        queue.sync { controller.stop(); recordPhase() }
    }

    func reply(to data: NSData, from uid: UInt32, send: @escaping (NSData) -> Void) {
        queue.async {
            let reply: ServiceReply
            let console = Self.consoleUID()
            if uid < 500 || uid != console {
                reply = .init(state: .init(hardware: .empty, control: .system),
                              error: "Fan control is available to the active user on this Mac.")
            } else if data.length <= ProfileDocument.byteLimit,
               let request = try? JSONDecoder().decode(ServiceCommand.self, from: data as Data) {
                reply = self.controller.handle(request, user: uid, console: console, now: self.now)
            } else {
                reply = .init(state: self.controller.state, error: "The fan control request was invalid.")
            }
            self.recordPhase()
            send((try? JSONEncoder().encode(reply) as NSData) ?? NSData())
        }
    }

    private func recordPhase() {
        let phase = controller.status.phase
        if phase != lastPhase {
            lastPhase = phase
            log.notice("Controller state is now \(phase.rawValue, privacy: .public)")
        }
    }
}

private final class Peer: NSObject, FanCheckXPC {
    private let host: Host
    private weak var connection: NSXPCConnection?

    init(host: Host, connection: NSXPCConnection) {
        self.host = host
        self.connection = connection
    }

    func request(_ data: NSData, withReply reply: @escaping (NSData) -> Void) {
        guard let connection else { reply(NSData()); return }
        host.reply(to: data, from: connection.effectiveUserIdentifier, send: reply)
    }
}

private final class Listener: NSObject, NSXPCListenerDelegate {
    private let host: Host
    private let requirement: String

    init(host: Host, appHash: String) {
        self.host = host
        requirement = FanCheckService.requirement(identifier: FanCheckService.appID, hash: appHash)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: FanCheckXPC.self)
        connection.exportedObject = Peer(host: host, connection: connection)
        connection.resume()
        return true
    }
}

private func probe() -> Int32 {
    let hardware = SMCFanHardware()
    let snapshot = hardware.sample()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(snapshot), let result = String(data: data, encoding: .utf8) else {
        return 1
    }
    print(result)
    return 0
}

private func recover() -> Int32 {
    let journal = DiskJournal()
    guard journal.pending else { return 0 }
    guard geteuid() == 0, SMCFanHardware.model == SMCFanHardware.initialModel else { return 1 }
    let controller = FanController(hardware: SMCFanHardware(allowsWrites: true), journal: journal)
    for _ in 0..<8 {
        controller.tick(now: ProcessInfo.processInfo.systemUptime, console: nil)
        if !journal.pending { return 0 }
        Thread.sleep(forTimeInterval: 0.2)
    }
    fputs("Could not verify that both fans returned to macOS control. Restart before uninstalling.\n", stderr)
    return 1
}

if CommandLine.arguments.dropFirst() == ["--probe"] { exit(probe()) }
if CommandLine.arguments.dropFirst() == ["--recover"] { exit(recover()) }

guard geteuid() == 0, let identity = FanCheckService.identity() else {
    fputs("Install the Fan Check helper using the repository installer.\n", stderr)
    exit(1)
}

private let host = Host()
let powerEvents = fc_watch_power({ context, sleeping in
    guard let context else { return }
    Unmanaged<Host>.fromOpaque(context).takeUnretainedValue().powerChanged(sleeping: sleeping)
}, Unmanaged.passUnretained(host).toOpaque())
if !powerEvents {
    host.disableWrites()
    log.error("Could not subscribe to power notifications. Fan writes are disabled.")
}
private let listenerDelegate = Listener(host: host, appHash: identity.appHash)
let listener = NSXPCListener(machServiceName: FanCheckService.serviceName)
listener.delegate = listenerDelegate
listener.resume()
let timer = host.startTimer()
let signals = [SIGTERM, SIGINT, SIGQUIT].map { sig -> DispatchSourceSignal in
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        host.stop()
        exit(0)
    }
    source.resume()
    return source
}
withExtendedLifetime((listener, listenerDelegate, timer, signals)) {
    CFRunLoopRun()
}
