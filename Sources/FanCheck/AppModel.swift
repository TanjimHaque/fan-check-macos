import AppKit
import FanCore
import Foundation

private enum ClientError: LocalizedError {
    case setup, unavailable
    var errorDescription: String? {
        switch self {
        case .setup: return "Install the fan control helper using the project setup instructions."
        case .unavailable: return "The fan control helper did not respond. Check its installation."
        }
    }
}

private final class PendingReply: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ServiceReply, Error>?
    private var connection: NSXPCConnection?

    init(_ continuation: CheckedContinuation<ServiceReply, Error>, connection: NSXPCConnection) {
        self.continuation = continuation
        self.connection = connection
    }

    func resolve(_ result: Result<ServiceReply, Error>) {
        lock.lock()
        let pending = continuation
        let connection = connection
        continuation = nil
        self.connection = nil
        lock.unlock()
        pending?.resume(with: result)
        connection?.invalidate()
    }
}

private enum HelperClient {
    static func send(_ command: ServiceCommand) async throws -> ServiceReply {
        guard let identity = FanCheckService.identity() else { throw ClientError.setup }
        let data = try JSONEncoder().encode(command)
        return try await withCheckedThrowingContinuation { continuation in
            let connection = NSXPCConnection(machServiceName: FanCheckService.serviceName, options: .privileged)
            let pending = PendingReply(continuation, connection: connection)
            connection.setCodeSigningRequirement(FanCheckService.requirement(
                identifier: FanCheckService.helperID, hash: identity.helperHash
            ))
            connection.remoteObjectInterface = NSXPCInterface(with: FanCheckXPC.self)
            connection.invalidationHandler = { pending.resolve(.failure(ClientError.unavailable)) }
            connection.resume()
            let endpoint = connection.remoteObjectProxyWithErrorHandler { _ in
                pending.resolve(.failure(ClientError.unavailable))
            } as? FanCheckXPC
            guard let endpoint else {
                pending.resolve(.failure(ClientError.unavailable))
                return
            }
            endpoint.request(data as NSData) { response in
                let value = Result { try JSONDecoder().decode(ServiceReply.self, from: response as Data) }
                pending.resolve(value)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                pending.resolve(.failure(ClientError.unavailable))
            }
        }
    }
}

private final class HardwareReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.fancheck.macos.readings", qos: .utility)
    private let hardware = SMCFanHardware()

    func read() async -> HardwareSnapshot {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.hardware.sample()) }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var profiles: [Profile] = Profile.presets
    @Published var draft: Profile = Profile.presets[1]
    @Published var editingMode: ControlMode = .curve
    @Published var state = ServiceState(hardware: .empty, control: .system)
    @Published private(set) var helperReady = false
    @Published private(set) var busy = false
    @Published var message: String?
    @Published var selectedFan = 0

    let demo: Bool
    private var timer: Timer?
    private var demoRuntime: DemoRuntime?
    private let reader = HardwareReader()
    private var updating = false
    private var firstRemote = true
    private var updateID = 0
    private var systemPending = false
    private var drafts: [UUID: Profile] = [:]
    private let file: URL

    init(demo: Bool, observe: Bool = true,
         profilesFile: URL = URL.applicationSupportDirectory.appendingPathComponent("Fan Check/profiles-v1.json")) {
        self.demo = demo
        file = profilesFile
        if demo {
            state.hardware = .preview
            var control = ControllerStatus.system
            control.phase = .active
            control.mode = .curve
            control.detail = "Your profile is active."
            control.profileName = draft.name
            control.profileID = draft.id
            state.control = control
            helperReady = true
            if observe {
                demoRuntime = DemoRuntime(profile: draft)
                timer = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        if let self, let runtime = self.demoRuntime { self.state = runtime.tick() }
                    }
                }
            }
        } else {
            if let data = try? Data(contentsOf: file), data.count <= 512 * 1024,
               let stored = try? JSONDecoder().decode([Profile].self, from: data),
               !stored.isEmpty, stored.count <= 50,
               Set(stored.map(\.id)).count == stored.count,
               stored.allSatisfy({ (try? $0.validated()) != nil }) {
                profiles = stored
                draft = profiles.first(where: { $0.id == Profile.presets[1].id }) ?? profiles[0]
            }
            if observe {
                timer = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    Task { @MainActor in await self?.refresh() }
                }
                Task { await refresh() }
            }
        }
    }

    var isDirty: Bool { profiles.first { $0.id == draft.id } != draft }
    var validation: String? {
        do { _ = try draft.validated(); return nil }
        catch { return error.localizedDescription }
    }
    var isTesting: Bool { state.control.phase == .testing || state.control.testRequested }
    var canApply: Bool { helperReady && state.hardware.canControl && !busy }
    var canReturnToSystem: Bool { helperReady || busy }

    func select(_ id: UUID) {
        rememberDraft()
        if let profile = profiles.first(where: { $0.id == id }) {
            draft = drafts[id] ?? profile
            selectedFan = 0
        }
    }

    func selectMode(_ mode: ControlMode) {
        editingMode = mode
        if mode == .system, canReturnToSystem { submit(.init(.system)) }
    }

    func create(copying: Bool) {
        guard profiles.count < 50 else { message = "Save up to 50 profiles."; return }
        let profile = copying
            ? draft.duplicate(named: uniqueName(draft.name, suffix: "copy"))
            : Profile.presets[1].duplicate(named: uniqueName("New profile"))
        do {
            _ = try profile.validated()
            var modified = profiles
            modified.append(profile)
            try persist(modified)
            rememberDraft()
            profiles = modified
            draft = profile
            selectedFan = 0
        } catch { message = error.localizedDescription }
    }

    private func uniqueName(_ base: String, suffix: String = "") -> String {
        let safeBase = String(decoding: Array(base.utf8.prefix(56)), as: UTF8.self)
        let stem = suffix.isEmpty ? safeBase : "\(safeBase) \(suffix)"
        var candidate = stem
        var index = 2
        while profiles.contains(where: { $0.name == candidate }) {
            candidate = "\(stem) \(index)"
            index += 1
        }
        return candidate
    }

    func save() {
        do {
            let profile = try draft.validated()
            var modified = profiles
            guard let index = modified.firstIndex(where: { $0.id == profile.id }) else { return }
            modified[index] = profile
            try persist(modified)
            profiles = modified
            drafts.removeValue(forKey: profile.id)
        } catch { message = error.localizedDescription }
    }

    func rename(to name: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard let index = profiles.firstIndex(where: { $0.id == draft.id }) else { return }
            var modified = profiles
            modified[index].name = cleaned
            _ = try modified[index].validated()
            try persist(modified)
            profiles = modified
            draft.name = cleaned
        } catch { message = error.localizedDescription }
    }

    func delete() {
        guard profiles.count > 1, state.control.profileID != draft.id else { return }
        let modified = profiles.filter { $0.id != draft.id }
        do {
            try persist(modified)
            drafts.removeValue(forKey: draft.id)
            profiles = modified
            draft = drafts[modified[0].id] ?? modified[0]
            selectedFan = 0
        } catch { message = error.localizedDescription }
    }

    func importProfile(from url: URL) {
        guard profiles.count < 50 else { message = "Save up to 50 profiles."; return }
        do {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: ProfileDocument.byteLimit + 1) ?? Data()
            var profile = try ProfileDocument.decode(data)
            profile.id = UUID()
            if profiles.contains(where: { $0.name == profile.name }) { profile.name = uniqueName(profile.name) }
            let modified = profiles + [profile]
            try persist(modified)
            profiles = modified
            select(profile.id)
        } catch { message = error.localizedDescription }
    }

    func apply() {
        guard editingMode != .system, canApply, validation == nil else { return }
        submit(.init(.apply, mode: editingMode, profile: draft))
    }

    func applyFromMenu(_ profile: Profile) {
        guard canApply else { return }
        select(profile.id)
        editingMode = state.control.mode == .fixed ? .fixed : .curve
        submit(.init(.apply, mode: editingMode, profile: profile))
    }

    private func rememberDraft() {
        drafts[draft.id] = isDirty ? draft : nil
    }

    func export(_ profile: Profile, to url: URL) {
        do {
            let valid = try profile.validated()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(ProfileDocument(profile: valid)).write(to: url, options: .atomic)
        } catch { message = error.localizedDescription }
    }

    func submit(_ command: ServiceCommand) {
        guard !busy else {
            if command.action == .system { systemPending = true }
            return
        }
        if demo {
            if let reply = demoRuntime?.submit(command) {
                state = reply.state
                message = reply.error
            }
            return
        }
        updateID += 1
        busy = true
        Task {
            defer {
                busy = false
                if systemPending {
                    systemPending = false
                    if command.action != .system { submit(.init(.system)) }
                }
            }
            do {
                let reply = try await HelperClient.send(command)
                state = reply.state
                helperReady = true
                if let error = reply.error { message = error }
            } catch {
                helperReady = false
                message = error.localizedDescription
            }
        }
    }

    private func persist(_ profiles: [Profile]) throws {
        guard !demo else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(profiles).write(to: file, options: .atomic)
    }

    private func refresh() async {
        guard !updating, !busy else { return }
        updating = true
        let captured = updateID
        defer { updating = false }
        do {
            let reply = try await HelperClient.send(.init(.status))
            guard captured == updateID else { return }
            if let error = reply.error { throw ProfileError.invalid(error) }
            state = reply.state
            helperReady = true
            if firstRemote, let id = reply.state.control.profileID {
                select(id)
                editingMode = reply.state.control.mode
            }
            firstRemote = false
        } catch {
            let snapshot = await reader.read()
            guard captured == updateID else { return }
            helperReady = false
            var control = ControllerStatus.system
            control.detail = "Fan control helper unavailable. Live readings are available."
            state = .init(hardware: snapshot, control: control)
        }
    }
}
