import Foundation
import CSMC
import Darwin

public struct FanReading: Codable, Equatable, Identifiable {
    public var id: Int
    public var actual: Double?
    public var target: Double?
    public var minimum: Double?
    public var maximum: Double?
    public var mode: UInt8?

    public init(id: Int, actual: Double?, target: Double?, minimum: Double?, maximum: Double?, mode: UInt8?) {
        self.id = id
        self.actual = actual
        self.target = target
        self.minimum = minimum
        self.maximum = maximum
        self.mode = mode
    }

    public var limits: ClosedRange<Double>? {
        guard let minimum, let maximum, minimum.isFinite, maximum.isFinite,
              minimum >= 500, maximum <= 10000, minimum < maximum else { return nil }
        return minimum...maximum
    }

    public var automatic: Bool { mode == 0 || mode == 3 }
}

public struct HardwareSnapshot: Codable, Equatable {
    public var model: String
    public var canControl: Bool
    public var cpu: Double?
    public var gpu: Double?
    public var thermal: String
    public var fans: [FanReading]

    public init(model: String, canControl: Bool, cpu: Double?, gpu: Double?, thermal: String, fans: [FanReading]) {
        self.model = model
        self.canControl = canControl
        self.cpu = cpu
        self.gpu = gpu
        self.thermal = thermal
        self.fans = fans
    }

    public func temperature(_ source: TemperatureSource) -> Double? {
        switch source {
        case .cpu: return cpu
        case .gpu: return gpu
        case .hottest:
            guard let cpu, let gpu else { return nil }
            return max(cpu, gpu)
        }
    }

    public var requiresSystemCooling: Bool {
        thermal == "serious" || thermal == "critical" || (cpu ?? 0) >= 90 || (gpu ?? 0) >= 90
    }

    public var hasControlReadings: Bool {
        guard thermal == "nominal" || thermal == "fair",
              let cpu, let gpu, (1...125).contains(cpu), (1...125).contains(gpu) else { return false }
        return canControl && fans.map(\.id) == [0, 1] && fans.allSatisfy { fan in
            fan.limits != nil && (fan.actual.map { (0...10000).contains($0) } ?? false) &&
            (fan.target.map { (0...10000).contains($0) } ?? false) && fan.mode != nil
        }
    }

    public static let empty = HardwareSnapshot(model: "", canControl: false, cpu: nil, gpu: nil, thermal: "unknown", fans: [])
    public static let preview = HardwareSnapshot(model: "MacBookPro18,2", canControl: true, cpu: 63, gpu: 57,
        thermal: "nominal", fans: [
            .init(id: 0, actual: 3020, target: 3100, minimum: 1499, maximum: 5348, mode: 1),
            .init(id: 1, actual: 3180, target: 3280, minimum: 1499, maximum: 5776, mode: 1)
        ])
}

public protocol FanHardware: AnyObject {
    func sample() -> HardwareSnapshot
    func setManual(fan: Int) -> Bool
    func target(fan: Int, rpm: Double) -> Bool
    func restore(fan: Int) -> Bool
    func reopen()
    func readFansIndependently() -> [FanReading]
}

public extension FanHardware {
    func reopen() {}
    func readFansIndependently() -> [FanReading] { sample().fans }
}

public final class SMCFanHardware: FanHardware {
    public static let initialModel = "MacBookPro18,2"
    public static let model: String = {
        var bytes = [CChar](repeating: 0, count: 128)
        var length = bytes.count
        guard sysctlbyname("hw.model", &bytes, &length, nil, 0) == 0 else { return "Unknown Mac" }
        return String(cString: bytes)
    }()

    private var connection: FCSMCConnection = 0
    private var recoveryReads = 0
    private let expectedModel: String
    private let allowsWrites: Bool

    public init(allowsWrites: Bool = false, model: String = SMCFanHardware.model) {
        self.allowsWrites = allowsWrites
        expectedModel = model
    }

    deinit { fc_smc_close(connection) }

    public func reopen() {
        fc_smc_close(connection)
        connection = 0
        recoveryReads = 0
    }

    public func readFansIndependently() -> [FanReading] {
        SMCFanHardware(model: expectedModel).sample().fans
    }

    private func byte(_ key: String) -> UInt8? {
        var value: UInt8 = 0
        return key.withCString { fc_smc_read_byte(connection, $0, &value) } ? value : nil
    }

    private func value(_ key: String, in range: ClosedRange<Double>) -> Double? {
        var value: Float = 0
        guard key.withCString({ fc_smc_read_float(connection, $0, &value) }),
              range.contains(Double(value)) else { return nil }
        return Double(value)
    }

    private func rpm(_ key: String) -> Double? { value(key, in: 0...10000) }

    private func temperatures(_ keys: [String], requireAll: Bool) -> Double? {
        let readings = keys.compactMap { value($0, in: 1...125) }
        return !requireAll || readings.count == keys.count ? readings.max() : nil
    }

    public func sample() -> HardwareSnapshot {
        if connection == 0 { connection = fc_smc_open() }
        let count = Int(byte("FNum") ?? 0)
        if count == 0 {
            recoveryReads += 1
            if recoveryReads >= 3 {
                fc_smc_close(connection)
                connection = 0
                recoveryReads = 0
            }
        } else {
            recoveryReads = 0
        }
        let fans = (0..<min(8, count)).map { index in
            FanReading(id: index, actual: rpm("F\(index)Ac"), target: rpm("F\(index)Tg"),
                       minimum: rpm("F\(index)Mn"), maximum: rpm("F\(index)Mx"),
                       mode: byte("F\(index)Md") ?? byte("F\(index)md"))
        }
        let validatedMap = expectedModel == Self.initialModel
        let cpuKeys = validatedMap
            ? ["Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"] : []
        let gpuKeys = validatedMap ? ["Tg05", "Tg0D", "Tg0L", "Tg0T"] : []
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        return .init(model: expectedModel,
                     canControl: validatedMap && count == 2 && fans.allSatisfy { $0.limits != nil && $0.mode != nil },
                     cpu: temperatures(cpuKeys, requireAll: allowsWrites),
                     gpu: temperatures(gpuKeys, requireAll: allowsWrites), thermal: thermal, fans: fans)
    }

    public func setManual(fan: Int) -> Bool {
        canWrite(fan) && fc_smc_set_fan_mode(connection, UInt32(fan), 1)
    }

    public func target(fan: Int, rpm: Double) -> Bool {
        canWrite(fan) && fc_smc_set_fan_target(connection, UInt32(fan), Float(rpm))
    }

    public func restore(fan: Int) -> Bool {
        guard canWrite(fan) else { return false }
        let key = "F\(fan)Md"
        if let mode = byte(key), mode == 0 || mode == 3 { return true }
        _ = fc_smc_set_fan_mode(connection, UInt32(fan), 0)
        guard let mode = byte(key) else { return false }
        return mode == 0 || mode == 3
    }

    private func canWrite(_ fan: Int) -> Bool {
        allowsWrites && expectedModel == Self.initialModel && (0...1).contains(fan)
    }
}
